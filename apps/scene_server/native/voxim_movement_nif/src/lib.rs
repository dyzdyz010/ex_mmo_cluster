//! 已发布碰撞版本的只读 BEAM 边界；事务在私有副本中构建完成后发布。
use rustler::{Atom, Binary, Encoder, Env, Error, NifResult, ResourceArc, Term};
use voxim_movement::{
    movement::{ContactFact, ImpulseInput, Input, Profile, RecoveryStatus, State, StepOutput},
    online::{self, ChunkCoord, Vec3, World},
};

#[cfg(feature = "concurrency-test")]
#[path = "../test-support/concurrency.rs"]
mod concurrency;

mod atoms { rustler::atoms! { ok, not_found, set, remove, clear, recovered, embedded } }
struct WorldResource(World);
#[rustler::resource_impl]
impl rustler::Resource for WorldResource {}
type Triple = (f64,f64,f64);
type StateTuple = (Triple,Triple,u32);

/// 接触事实精确 11-tuple（对应 ContactFact 字段顺序，末尾附带命中结构身份）。
#[derive(rustler::NifTuple)]
struct ContactTuple {
    point: Triple,
    normal: Triple,
    local_y: f64,
    approach_mps: f64,
    tangent_mps: f64,
    impulse_n_ns: f64,
    dissipated_j: f64,
    kind: u8,
    walkable: u8,
    structure_seq: u64,
    structure_n: u32,
}

/// 步进能量与脚下支撑结构精确 7-tuple。
type EnergyTuple = (Triple,f64,f64,f64,u32,u64,u32);

fn finite(x:f64)->NifResult<f64> { if x.is_finite() {Ok(x)} else {Err(Error::BadArg)} }
fn positive(x:f64)->NifResult<f64> { let v=finite(x)?; if v>0.0 {Ok(v)} else {Err(Error::BadArg)} }
fn non_negative(x:f64)->NifResult<f64> { let v=finite(x)?; if v>=0.0 {Ok(v)} else {Err(Error::BadArg)} }
fn unit_factor(x:f64)->NifResult<f64> { let v=finite(x)?; if v>0.0 && v<=1.0 {Ok(v)} else {Err(Error::BadArg)} }
fn vector(t:Triple)->NifResult<Vec3> { Ok(Vec3{x:finite(t.0)?,y:finite(t.1)?,z:finite(t.2)?}) }
fn positive_vector(t:Triple)->NifResult<Vec3> { Ok(Vec3{x:positive(t.0)?,y:positive(t.1)?,z:positive(t.2)?}) }
fn structure_seq(seq:u64)->NifResult<u64> { if seq>=1 {Ok(seq)} else {Err(Error::BadArg)} }
fn bit(x:u32)->NifResult<u32> { if x<=1 {Ok(x)} else {Err(Error::BadArg)} }
fn action_flags(x:u32)->NifResult<u32> { if x<=3 {Ok(x)} else {Err(Error::BadArg)} }
fn state(t:StateTuple)->NifResult<State> {
    let p=vector(t.0)?; let v=vector(t.1)?;
    Ok(State{position:[p.x,p.y,p.z],velocity:[v.x,v.y,v.z],grounded:bit(t.2)?})
}
fn tuple(s:State)->StateTuple { ((s.position[0],s.position[1],s.position[2]),(s.velocity[0],s.velocity[1],s.velocity[2]),s.grounded) }
fn contact_tuple(c:ContactFact)->ContactTuple {
    ContactTuple {
        point: (c.point[0],c.point[1],c.point[2]),
        normal: (c.normal[0],c.normal[1],c.normal[2]),
        local_y: c.local_y,
        approach_mps: c.approach_mps,
        tangent_mps: c.tangent_mps,
        impulse_n_ns: c.impulse_n_ns,
        dissipated_j: c.dissipated_j,
        kind: c.kind,
        walkable: c.walkable,
        structure_seq: c.structure_seq,
        structure_n: c.structure_n,
    }
}
fn output_tuple(out:StepOutput)->(StateTuple,Vec<ContactTuple>,EnergyTuple) {
    let count=(out.contact_count as usize).min(out.contacts.len());
    let contacts=out.contacts[..count].iter().copied().map(contact_tuple).collect();
    let energy=(
        (out.pre_contact_velocity[0],out.pre_contact_velocity[1],out.pre_contact_velocity[2]),
        out.impulse_delta_k_j,
        out.friction_dissipated_j,
        out.safety_cap_removed_j,
        out.contacts_dropped,
        out.support_structure_seq,
        out.support_structure_n,
    );
    (tuple(out.state),contacts,energy)
}
fn profile(term:Term)->NifResult<Profile> {
    let fields=rustler::types::tuple::get_tuple(term)?;
    if fields.len()!=19 {return Err(Error::BadArg);}
    let values=fields.into_iter().map(|t|finite(t.decode()?)).collect::<NifResult<Vec<f64>>>()?;
    let p=Profile{radius:values[0],half_height:values[1],speed:values[2],acceleration:values[3],braking:values[4],
        air_braking:values[5],friction:values[6],braking_friction_factor:values[7],air_control:values[8],
        gravity:values[9],jump_speed:values[10],step_height:values[11],snap_distance:values[12],skin:values[13],slope_radians:values[14],
        mass_kg:values[15],ground_slide_friction:values[16],air_drag_coeff:values[17],max_speed_mps:values[18]};
    if !(p.mass_kg>0.0 && p.ground_slide_friction>=0.0 && p.air_drag_coeff>=0.0 && p.max_speed_mps>p.speed) {
        return Err(Error::BadArg);
    }
    Ok(p)
}
fn coord(term:Term)->NifResult<ChunkCoord> { let (x,y,z)=term.decode::<(i32,i32,i32)>()?; Ok(ChunkCoord{x,y,z}) }
enum Operation<'a> {
    Set(ChunkCoord,usize,f64,Vec3,Binary<'a>),
    Remove(ChunkCoord),
}
fn operation(term:Term<'_>)->NifResult<Operation<'_>> {
    let fields=rustler::types::tuple::get_tuple(term)?;
    match fields.as_slice() {
        [tag,c] if tag.decode::<Atom>()?==atoms::remove() => Ok(Operation::Remove(coord(*c)?)),
        [tag,c,n,scale,origin,cells] if tag.decode::<Atom>()?==atoms::set() => {
            let n=n.decode::<u32>()? as usize;
            let cells=cells.decode::<Binary>()?;
            if n.checked_pow(3)!=Some(cells.len()) {return Err(Error::BadArg);}
            Ok(Operation::Set(coord(*c)?,n,finite(scale.decode()?)?,vector(origin.decode()?)?,cells))
        },
        _=>Err(Error::BadArg),
    }
}

enum SolidOperation {
    Set(u64, u32, Vec3, Vec3),
    Remove(u64, u32),
}
fn solid_operation(term:Term<'_>)->NifResult<SolidOperation> {
    let fields=rustler::types::tuple::get_tuple(term)?;
    match fields.as_slice() {
        [tag,seq,n] if tag.decode::<Atom>()?==atoms::remove() => {
            Ok(SolidOperation::Remove(structure_seq(seq.decode()?)?,n.decode()?))
        },
        [tag,seq,n,center,half] if tag.decode::<Atom>()?==atoms::set() => {
            Ok(SolidOperation::Set(
                structure_seq(seq.decode()?)?,
                n.decode()?,
                vector(center.decode()?)?,
                positive_vector(half.decode()?)?,
            ))
        },
        _=>Err(Error::BadArg),
    }
}
fn decode_chunk_operations<'a>(operations:Vec<Term<'a>>)->NifResult<Vec<Operation<'a>>> {
    let operations=operations.into_iter().map(operation).collect::<NifResult<Vec<_>>>()?;
    let mut previous=None;
    for operation in &operations {
        let c=match operation { Operation::Set(c,..)|Operation::Remove(c)=>*c };
        if previous.is_some_and(|p|p>=c) {return Err(Error::BadArg);}
        previous=Some(c);
    }
    Ok(operations)
}
fn decode_solid_operations(operations:Vec<Term<'_>>)->NifResult<Vec<SolidOperation>> {
    let operations=operations.into_iter().map(solid_operation).collect::<NifResult<Vec<_>>>()?;
    let mut previous:Option<(u64,u32)>=None;
    for operation in &operations {
        let key=match operation { SolidOperation::Set(seq,n,..)|SolidOperation::Remove(seq,n)=>(*seq,*n) };
        if previous.is_some_and(|p|p>=key) {return Err(Error::BadArg);}
        previous=Some(key);
    }
    Ok(operations)
}

#[rustler::nif]
fn new_world(env:Env<'_>)->Term<'_> { ResourceArc::new(WorldResource(World::new())).encode(env) }

#[rustler::nif(schedule = "DirtyCpu")]
fn world_stats(resource:ResourceArc<WorldResource>)->(u64,u64,u64) {
    let stats=resource.0.stats();
    (stats.collider_count,stats.compound_count,stats.compound_child_count)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn set_chunks<'a>(env:Env<'a>, resource:ResourceArc<WorldResource>, operations:Vec<Term<'a>>)->NifResult<Term<'a>> {
    let operations=decode_chunk_operations(operations)?;
    // Rapier 克隆 collider/BVH 索引，SharedShape 继续引用未修改的几何。
    let mut world=resource.0.clone();
    for operation in operations {
        match operation {
            Operation::Set(c,n,scale,origin,cells)=>world.set_chunk(c,cells.as_slice(),n,scale,origin),
            Operation::Remove(c)=>world.remove_chunk(c),
        }
    }
    world.refresh();
    Ok(ResourceArc::new(WorldResource(world)).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn set_structures<'a>(env:Env<'a>, resource:ResourceArc<WorldResource>, operations:Vec<Term<'a>>)->NifResult<Term<'a>> {
    let operations=decode_solid_operations(operations)?;
    let mut world=resource.0.clone();
    for operation in operations {
        match operation {
            SolidOperation::Set(seq,n,center,half)=>world.set_structure(seq,n,center,half),
            SolidOperation::Remove(seq,n)=>world.remove_structure(seq,n),
        }
    }
    world.refresh();
    Ok(ResourceArc::new(WorldResource(world)).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn apply_updates<'a>(
    env:Env<'a>,
    resource:ResourceArc<WorldResource>,
    chunk_operations:Vec<Term<'a>>,
    solid_operations:Vec<Term<'a>>,
)->NifResult<Term<'a>> {
    let chunk_operations=decode_chunk_operations(chunk_operations)?;
    let solid_operations=decode_solid_operations(solid_operations)?;
    let mut world=resource.0.clone();
    for operation in chunk_operations {
        match operation {
            Operation::Set(c,n,scale,origin,cells)=>world.set_chunk(c,cells.as_slice(),n,scale,origin),
            Operation::Remove(c)=>world.remove_chunk(c),
        }
    }
    for operation in solid_operations {
        match operation {
            SolidOperation::Set(seq,n,center,half)=>world.set_structure(seq,n,center,half),
            SolidOperation::Remove(seq,n)=>world.remove_structure(seq,n),
        }
    }
    world.refresh();
    Ok(ResourceArc::new(WorldResource(world)).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn set_structure<'a>(
    env:Env<'a>,
    resource:ResourceArc<WorldResource>,
    seq:u64,
    n:u32,
    center:Triple,
    half:Triple,
)->NifResult<Term<'a>> {
    let seq=structure_seq(seq)?;
    let center=vector(center)?;
    let half=positive_vector(half)?;
    let mut world=resource.0.clone();
    world.set_structure(seq,n,center,half);
    world.refresh();
    Ok(ResourceArc::new(WorldResource(world)).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn remove_structure<'a>(
    env:Env<'a>,
    resource:ResourceArc<WorldResource>,
    seq:u64,
    n:u32,
)->NifResult<Term<'a>> {
    let seq=structure_seq(seq)?;
    let mut world=resource.0.clone();
    world.remove_structure(seq,n);
    world.refresh();
    Ok(ResourceArc::new(WorldResource(world)).encode(env))
}

fn impulse_input((j, source_kind): (Triple, u8)) -> NifResult<ImpulseInput> {
    let v = vector(j)?;
    if source_kind > 3 { return Err(Error::BadArg); }
    Ok(ImpulseInput { impulse_ns: [v.x, v.y, v.z], source_kind, _pad: [0; 7] })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn step_characters(
    env:Env<'_>,
    resource:ResourceArc<WorldResource>,
    p:Term,
    characters:Vec<(u64,StateTuple,(f64,f64,u32),f64,f64,Vec<(Triple,u8)>)>
)->NifResult<Vec<(u64,StateTuple,Vec<ContactTuple>,EnergyTuple)>> {
    let _ = env;
    let p=profile(p)?;
    let mut previous=None;
    let characters=characters.into_iter().map(|(id,s,(x,z,flags),movement_factor,input_limit,impulses)| {
        if previous.is_some_and(|p|p>=id) {return Err(Error::BadArg);}
        previous=Some(id);
        let impulses=impulses.into_iter().map(impulse_input).collect::<NifResult<Vec<_>>>()?;
        Ok((
            id,
            state(s)?,
            Input{x:finite(x)?,z:finite(z)?,action_flags:action_flags(flags)?},
            unit_factor(movement_factor)?,
            unit_factor(input_limit)?,
            impulses,
        ))
    }).collect::<NifResult<Vec<_>>>()?;
    let world=&resource.0;
    #[cfg(feature = "concurrency-test")]
    concurrency::meet(env);
    Ok(characters.into_iter().map(|(id,s,i,mf,il,impulses)| {
        // 本分支仍处 Hello 54（未合入 master 的 Slice 4b 运动学结构），同步适配同级 ../Voxim 的 online::World::step 新增的 step_time_us 参数（无运动结构时为 0）。
        let (next,contacts,energy)=output_tuple(world.step(&p,s,i,mf,il,&impulses,0));
        (id,next,contacts,energy)
    }).collect())
}

#[rustler::nif]
fn query_bounds(p:Term,s:StateTuple,impulse_dv_bound:f64)->NifResult<(Triple,Triple)> {
    // 无活跃运动学结构时 kinematic_dv_bound 固定为 0.0。
    let b=online::query_bounds(&profile(p)?,state(s)?,non_negative(impulse_dv_bound)?,0.0);
    Ok(((b.min.x,b.min.y,b.min.z),(b.max.x,b.max.y,b.max.z)))
}

#[rustler::nif]
fn constrain_travel(previous:StateTuple,next:StateTuple,bounds:(Triple,Triple))->NifResult<StateTuple> {
    Ok(tuple(online::constrain_travel(state(previous)?,state(next)?,
        online::Aabb{min:vector(bounds.0)?,max:vector(bounds.1)?})))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn find_spawn<'a>(env:Env<'a>,resource:ResourceArc<WorldResource>,p:Term,probe:Triple,min_center_y:f64)->NifResult<Term<'a>> {
    let p=profile(p)?; let probe=vector(probe)?; let min_center_y=finite(min_center_y)?;
    let found=resource.0.find_spawn(&p,probe,min_center_y);
    Ok(if found.found==1 {(atoms::ok(),tuple(found.state)).encode(env)} else {atoms::not_found().encode(env)})
}

/// 几何变更拍上的纯几何有界恢复；返回 `{:clear | :recovered | :embedded, state}`。
#[rustler::nif(schedule = "DirtyCpu")]
fn recover_geometry(
    resource:ResourceArc<WorldResource>,
    p:Term,
    s:StateTuple,
    travel_bounds:(Triple,Triple),
)->NifResult<(Atom,StateTuple)> {
    let p=profile(p)?;
    let s=state(s)?;
    let bounds=online::Aabb{min:vector(travel_bounds.0)?,max:vector(travel_bounds.1)?};
    let res=resource.0.recover_from_geometry_change(&p,s,bounds);
    let status=match res.status {
        x if x==RecoveryStatus::Clear as u32 => atoms::clear(),
        x if x==RecoveryStatus::Recovered as u32 => atoms::recovered(),
        _ => atoms::embedded(),
    };
    Ok((status,tuple(res.state)))
}

#[cfg(not(feature = "concurrency-test"))]
rustler::init!("Elixir.SceneServer.Native.VoximMovement");
#[cfg(feature = "concurrency-test")]
rustler::init!("Elixir.VoximNifConcurrencyProbe");
